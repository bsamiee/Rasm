internal import Algorithms
internal import Canvas
internal import Encoding
internal import Foundation
internal import Interface
internal import Pointer
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ResponsePlot {
    nonisolated struct Sample: Sendable {
        let input: Double
        let value: Double
        var counts: Double?
        var turns: Double?
        var points: Double?
        var system: Double?
        var second: Double?
        var skips = false
        var warning = false

        var reference: Double { system ?? value }
        var lower: Double { min(second ?? value, value) }
        var upper: Double { max(second ?? value, value) }
    }

    nonisolated enum Quantity: Sendable {
        case gain
        case points
        case share

        @MainActor var scale: (cache: ReferenceWritableKeyPath<Cache, (Measurement, Samples)?>, projection: NumericScale.Position, unit: PointerBar.Unit?) {
            switch self {
            case .gain: (\.response, .logarithmic, .multiplier)
            case .points: (\.response, .logarithmic, .suffix("pt"))
            case .share: (\.timing, .linear, nil)
            }
        }

        func text(_ value: Double, in locale: Locale) -> String {
            let precision = FloatingPointFormatStyle<Double>.number.locale(locale).precision(.fractionLength(0...2))
            return switch self {
            case .gain: String(localized: "×\(precision.format(value))", locale: locale)
            case .points: String(localized: "\(precision.format(value)) pt", locale: locale)
            case .share: value.formatted(.percent.locale(locale).precision(.fractionLength(0...1)))
            }
        }
    }

    nonisolated enum Transfer: Equatable, Sendable {
        struct Curve: Equatable, Sendable {
            let model: ResponseModel
            var comparison: ResponseModel?
            var tick: Double?
            var marksTicks = false
            var marksSkips = false
            var stepsPerTurn: Double?
        }

        case response(Curve)
        case glide(Duration, comparison: Duration?)
        case smoothing(WheelSmoothing)
    }

    nonisolated struct Measurement: Equatable, Sendable {
        let transfer: Transfer
        let domain: ClosedRange<Double>
        let knots: [Double]
        let precision: ClosedRange<Double>?
        let resolution: Int
        let denseTickLimit: Int
    }

    final class Cache {
        var response: (Measurement, Samples)?
        var timing: (Measurement, Samples)?
        let histogram = HistogramCache<SpeedDistribution, SpeedDistribution.Bin>()
    }

    nonisolated struct Samples: Sendable {
        var values: [Sample] = []
        var reportTicks: [(count: Int, speed: Double)] = []
        var dots: [Sample] = []
        var runs: [ArraySlice<Sample>] = []
        var audio: ChartData<Double> = []
    }

    var domain: ClosedRange<Double>
    var range: ClosedRange<Double>
    let unit: LocalizedStringResource
    let response: LocalizedStringResource
    var quantity = Quantity.gain
    var data = Samples()
    var ridge: [SpeedDistribution.Bin] = []
    var needsMotion = false
    var cliff: Double?
    var guides: [(position: Double, pixels: Double?)] = []
    var rules: [Double] = []
    var floor: Double?
    var zones: [ClosedRange<Double>] = []
    var ceiling: (from: Double, to: Double, value: Double)?
    var handles: [ChartHandle<PointerBar.Parameter>] = []
    var bars: [PointerBar] = []
    var rise: PointerField<CurveCalibration.Rise>?

    func bar(_ id: PointerBar.Parameter) -> PointerBar? { bars.first { bar in bar.id == id } }

    // --- [MEASUREMENT]

    mutating func measure(_ transfer: Transfer, editor: PointerEditor, including breaks: [Double] = []) throws(PointerError) {
        let edges = zones.flatMap { zone in [zone.lowerBound, zone.upperBound] }
        let knots = breaks + edges + [floor, ceiling?.from, ceiling?.to].compactMap(\.self)
        let request = Measurement(transfer: transfer, domain: domain, knots: knots, precision: zones.first, resolution: editor.resolution, denseTickLimit: editor.denseTickLimit)
        let held = editor.cache[keyPath: quantity.scale.cache]
        let drawn = try held?.0 == request ? held : editor.resolution > 0 ? (request, request.samples(for: response, along: quantity.scale.projection)) : nil
        editor.cache[keyPath: quantity.scale.cache] = drawn ?? held
        data = drawn?.1 ?? data
    }

    mutating func draw(_ speeds: SpeedDistribution, step: Double, editor: PointerEditor) throws(PointerError) {
        ridge = try editor.resolution > 0 ? editor.cache.histogram.bins(for: speeds, step: step) { () throws(PointerError) in try speeds.bins(countSpeed: step) } : []
    }

    // --- [CONTROLS]

    mutating func speed(_ bar: PointerBar?, at input: Double?) {
        let placed = bar.flatMap { bar in input.flatMap { input in bar.scale.canMove ? (bar: bar, input: input) : nil } }
        needsMotion = needsMotion || placed == nil
        place([placed].compactMap(\.self))
    }

    private mutating func place(_ added: [(bar: PointerBar, input: Double)]) {
        domain = added.reduce(domain) { domain, point in min(point.input, domain.lowerBound)...max(point.input, domain.upperBound) }
        range = added.reduce(range) { range, point in
            min(range.lowerBound, point.bar.scale.range.lowerBound, point.bar.initial)...max(range.upperBound, point.bar.scale.range.upperBound, point.bar.initial)
        }
        bars += added.map(\.bar)
        handles += added.map { bar, input in
            ChartHandle(
                id: bar.id, point: bar.field.edit.map({ value in SIMD2(input, value) }, { next, _ in next.y }), x: AdjustableAxis("Input", on: NumericScale(in: input...input)), y: bar.axis,
                reset: (Text("Reset"), bar.reset), recommendation: bar.suggested.map { value in (SIMD2(input, value), bar.reason, bar.recommend) })
        }
    }

    mutating func grip(
        _ bar: PointerBar?, along edge: Edge = .top, position: @escaping @MainActor (Double) -> Double? = { value in value }, value: @escaping @MainActor (Double) -> Double? = { value in value }
    ) {
        let added = [bar].compactMap(\.self)
        bars += added
        rules += added.compactMap { bar in position(bar.field.edit.value) }
        handles += added.map { bar in
            ChartHandle(
                id: bar.id, value: bar.field.edit, axis: bar.axis, along: edge, conversion: (position: position, value: value), reset: (Text("Reset"), bar.reset),
                recommendation: bar.suggested.map { value in (value, bar.reason, bar.recommend) })
        }
    }

    private mutating func horizontal(_ added: [PointerBar], ordinate: (Double) throws(PointerError) -> Double) throws(PointerError) {
        domain = added.map(\.scale.range).reduce(domain) { domain, limits in min(domain.lowerBound, limits.lowerBound)...max(domain.upperBound, limits.upperBound) }
        let drawn = domain
        handles += try added.map { bar throws(PointerError) in
            let limits = bar.scale.range
            let end = bar.maximum == nil ? limits.upperBound : drawn.upperBound
            let x = end == limits.upperBound ? bar.axis : AdjustableAxis(bar.id.title, on: .logarithmic(limits.lowerBound...end), unit: bar.unit?.label)
            func position(_ speed: Double) -> Double { speed == limits.upperBound ? end : speed }
            let height = try ordinate(position(bar.field.edit.value))
            let point = bar.field.edit.map({ speed in SIMD2(position(speed), height) }, { point, _ in min(point.x, limits.upperBound) })
            return ChartHandle(id: bar.id, point: point, x: x, y: AdjustableAxis(response, on: NumericScale(in: height...height)), reset: (Text("Reset"), bar.reset))
        }
        bars += added
    }

    // --- [CURVES]

    mutating func edit(
        _ requested: PointerField<CurveCalibration.Request>, calibration: CurveCalibration, limits maximum: CurveCalibration.Limits, whole: (values: [Double], suggestion: Double?), knee: Double?,
        report: @escaping (PointerError) -> Void, ordinate: @escaping (Double, ParametricCurve) throws(PointerError) -> Double
    ) throws(PointerError) -> ParametricCurve {
        let style = PointerBar.Style(quantity)
        let original = requested.edit.value
        let current = try calibration.projecting(.low(original.low), from: original)
        let delivered = try calibration.delivered(by: original)
        let limits = current.limits
        func component<Part: Equatable>(_ path: WritableKeyPath<CurveCalibration.Request, Part>, _ edit: @escaping (Part) -> CurveCalibration.Edit) throws(PointerError) -> PointerField<Part> {
            try requested.projecting(
                { request throws(PointerError) in try calibration.delivered(by: request).request[keyPath: path] }, report: report,
                restoring: { baseline, request in
                    var next = request
                    next[keyPath: path] = baseline[keyPath: path]
                    return next
                }, write: { proposed, request throws(PointerError) in try calibration.applying(edit(proposed), to: request) })
        }
        let lows = try PointerError.require(limits.low, or: .infeasible)
        let ratios = try PointerError.require(limits.ratio, or: .infeasible)
        let knees = try PointerError.require(limits.knee, or: .infeasible)
        let isRising = current.accepted.ratio > 1
        let low = PointerBar(
            id: style.low, field: try component(\.low, CurveCalibration.Edit.low), scale: .logarithmic(lows).attracting(whole.values, within: Theme.panel.adjustment.sliderReach),
            unit: quantity.scale.unit, digits: style.lowDigits, reach: style.lowReach, recommendation: whole.suggestion.map { value in (value, style.lowReason, nil) })
        let acceleration = PointerBar(id: .acceleration, field: try component(\.ratio, CurveCalibration.Edit.ratio), scale: .logarithmic(ratios), unit: .multiplier, minimum: "Off")
        let kneeBar = PointerBar(
            id: .knee, field: try component(\.knee) { speed in .knee(at: speed) }, scale: .logarithmic(knees).attracting([knee].compactMap(\.self), within: Theme.panel.adjustment.sliderReach),
            unit: .suffix(unit), digits: style.kneeDigits, reach: style.kneeReach, recommendation: isRising ? knee.map { speed in (speed, "Start of the fastest tenth of measured motion", nil) } : nil)
        place([(low, calibration.slow)])
        bars += [acceleration, kneeBar]
        rise = try component(\.rise, CurveCalibration.Edit.rise)
        let origin = requested.edit.origin ?? original
        let top = try calibration.projecting(.low(origin.low), from: origin).accepted.low * (maximum.ratio ?? ratios).upperBound
        range = try range.lowerBound...max(range.upperBound, top, calibration.delivered(by: origin).limitingGain ?? top)
        func position(_ request: CurveCalibration.Request) throws(PointerError) -> SIMD2<Double> {
            let (curve, actual, _) = try calibration.delivered(by: request)
            return try SIMD2(actual.knee, ordinate(actual.knee, curve))
        }
        let dragged = try requested.projecting(position, report: report) { next, prior throws(PointerError) in try calibration.projecting(.knee(at: next.x, value: next.y), from: prior).accepted }
        let adjusted = try requested.projecting(position, report: report) { next, prior throws(PointerError) in
            let held = try position(prior)
            return try calibration.projecting(next.x == held.x ? .knee(at: held.x, value: next.y) : .knee(at: next.x), from: prior).accepted
        }
        let hint = try kneeBar.suggested.map { proposed throws(PointerError) in try position(calibration.projecting(.knee(at: proposed), from: original).accepted) }
        handles.append(
            ChartHandle(
                id: .knee, point: dragged.edit, x: kneeBar.axis, y: AdjustableAxis(style.value, on: .logarithmic(range)), adjustment: adjusted.edit, reset: (Text("Reset"), kneeBar.reset),
                recommendation: hint.map { point in (point, kneeBar.reason, kneeBar.recommend) }))
        let rollOff = try limits.rollOff.map { end throws(PointerError) in
            let field = try component(\.rollOff, CurveCalibration.Edit.rollOff)
            let speed = field.over(field.edit.map({ speed in speed ?? end.upperBound }, { speed, _ in speed >= end.upperBound ? nil : speed }))
            return PointerBar(id: .rollOff, field: speed, scale: .logarithmic(end), unit: .suffix(unit), digits: style.kneeDigits, maximum: "Never")
        }
        try horizontal([rollOff].compactMap(\.self)) { speed throws(PointerError) in try ordinate(speed, delivered.curve) }
        ceiling = isRising ? delivered.limitingGain.map { value in (delivered.request.knee, delivered.request.rollOff ?? domain.upperBound, value) } : nil
        return delivered.curve
    }

    mutating func edit(
        _ field: PointerField<ParametricCurve>, calibration: CurveCalibration, limits: CurveCalibration.Limits, reference: Double?, report: @escaping (PointerError) -> Void,
        ordinate: (Double, ParametricCurve) throws(PointerError) -> Double
    ) throws(PointerError) -> ParametricCurve {
        let encoded = try field.edit.value.encoded()
        switch reference {
        case let measured? where measured > calibration.slow: try edit(field, drawing: encoded, calibration: calibration, limits: limits, measured: measured, report: report, ordinate: ordinate)
        case .some, nil: needsMotion = true
        }
        return encoded
    }

    private mutating func edit(
        _ field: PointerField<ParametricCurve>, drawing encoded: ParametricCurve, calibration: CurveCalibration, limits: CurveCalibration.Limits, measured: Double,
        report: @escaping (PointerError) -> Void, ordinate: (Double, ParametricCurve) throws(PointerError) -> Double
    ) throws(PointerError) {
        let first = calibration.slow
        let current = try calibration.reading(of: encoded, reference: measured)
        func read(_ parameters: ParametricCurve) throws(PointerError) -> CurveCalibration.Reading {
            try parameters == encoded ? current : calibration.reading(of: parameters.encoded(), reference: measured)
        }
        func control(
            _ term: ParametricCurve.Term, value: @escaping (CurveCalibration.Reading) -> Double, edit: @escaping (Double) -> CurveCalibration.Edit
        ) throws(PointerError) -> PointerField<Double> {
            try field.projecting(
                { parameters throws(PointerError) in try value(read(parameters)) }, report: report,
                restoring: { original, prior throws(PointerError) in try prior.replacing(term, with: original[term]) },
                write: { value, prior throws(PointerError) in try calibration.projecting(edit(value), from: prior, reference: measured).parameters })
        }
        let speed = PointerBar(
            id: .speed, field: try control(.linear, value: \.low, edit: CurveCalibration.Edit.low), scale: .logarithmic(limits.low ?? range), unit: .multiplier, digits: 2,
            reach: Theme.panel.adjustment.verticalReach)
        let acceleration = PointerBar(
            id: .acceleration, field: try control(.parabolic, value: { reading in reading.ratio ?? 1 }, edit: CurveCalibration.Edit.ratio), scale: .logarithmic(limits.ratio ?? range),
            unit: .multiplier, minimum: "Off")
        let knee = PointerBar(
            id: .knee, field: try control(.knee, value: { reading in reading.knee ?? first }, edit: { speed in .knee(at: speed) }), scale: .logarithmic(limits.knee ?? domain), unit: .suffix(unit))
        place([(speed, first)])
        bars.append(acceleration)
        let bend = try field.projecting(
            { curve throws(PointerError) in
                let result = try read(curve)
                return SIMD2(measured, result.low * (result.ratio ?? 1))
            }, report: report, write: { next, curve throws(PointerError) in try calibration.projecting(.ratio(next.y / read(curve).low), from: curve, reference: measured).parameters })
        let base = try field.edit.origin.map(read)?.low ?? current.low
        range = range.lowerBound...max(range.upperBound, base * acceleration.scale.range.upperBound)
        handles.append(
            ChartHandle(
                id: .acceleration, point: bend.edit, x: AdjustableAxis("Finger speed", on: NumericScale(in: measured...measured)), y: AdjustableAxis("Gain", on: .logarithmic(range)),
                reset: (Text("Reset"), acceleration.reset)))
        try horizontal([knee]) { speed throws(PointerError) in try ordinate(speed, encoded) }
    }
}

extension PointerBar {
    fileprivate struct Style {
        let low: Parameter
        let lowDigits: Int
        let lowReach: NumericScale.Reach
        let lowReason: LocalizedStringResource
        let kneeDigits: Int
        let kneeReach: NumericScale.Reach
        let value: LocalizedStringResource

        init(_ quantity: ResponsePlot.Quantity) {
            let adjustment = Theme.panel.adjustment
            switch quantity {
            case .gain, .share:
                (low, lowDigits, lowReach, lowReason) = (.speed, 2, adjustment.verticalReach, "One display pixel per sensor count")
                (kneeDigits, kneeReach, value) = (1, adjustment.verticalReach, "Gain")
            case .points:
                (low, lowDigits, lowReach, lowReason) = (.distance, 0, adjustment.horizontalReach, "Whole points at each wheel increment")
                (kneeDigits, kneeReach, value) = (0, adjustment.horizontalReach, "Points")
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ResponsePlot.Measurement {
    fileprivate func samples(for response: LocalizedStringResource, along projection: NumericScale.Position) throws(PointerError) -> ResponsePlot.Samples {
        let tick =
            switch transfer {
            case .response(let curve): curve.tick
            case .glide, .smoothing: Double?.none
            }
        let reportTicks = tick.map { unit in ChartScale<Double>.wholeTicks(in: domain, unit: unit, intervals: resolution, dense: denseTickLimit).map { ($0.count, $0.value) } } ?? []
        let stops = ChartScale<Double>(projection).samples(in: domain, intervals: resolution, including: knots + reportTicks.map(\.1))
        let samples = try sampled(at: stops)
        func series(_ name: LocalizedStringResource, _ key: KeyPath<ResponsePlot.Sample, Double?>) -> ChartSeries<Double>? {
            samples.first.flatMap { sample in sample[keyPath: key] }.map { _ in ChartSeries(String(localized: name), samples: samples.map { sample in .init(sample.input, sample[keyPath: key]) }) }
        }
        let delivered = ChartSeries<Double>(String(localized: response), samples: samples.map { sample in .init(sample.input, sample.value) })
        return .init(
            values: samples, reportTicks: reportTicks.map { count, speed in (count: count, speed: speed) }, dots: dots(among: samples, at: reportTicks),
            runs: samples.chunked { first, second in first.skips == second.skips && first.warning == second.warning },
            audio: ChartData([delivered, series("System", \.system), series("Second step", \.second)].compactMap(\.self)))
    }

    private func dots(among samples: [ResponsePlot.Sample], at ticks: [(Int, Double)]) -> [ResponsePlot.Sample] {
        switch transfer {
        case .response(let curve) where curve.marksTicks:
            let marks = Set(ticks.lazy.filter { count, _ in count <= denseTickLimit || count.nonzeroBitCount == 1 }.map { _, speed in speed })
            return samples.filter { sample in marks.contains(sample.input) }
        case .response, .glide, .smoothing: return []
        }
    }

    private func sampled(at stops: [Double]) throws(PointerError) -> [ResponsePlot.Sample] {
        switch transfer {
        case .response(let curve):
            let system = try curve.comparison?.readings(at: stops)
            return try zip(stops, curve.model.readings(at: stops)).enumerated().map { position, sample -> ResponsePlot.Sample in
                let (speed, reading) = sample
                let skips = curve.marksSkips && reading.skipsPixels
                return .init(
                    input: speed, value: reading.value, counts: reading.counts ?? curve.tick.map { unit in max(1, (speed / unit).rounded(.down)) },
                    turns: curve.stepsPerTurn.map { steps in speed / steps }, points: reading.points, system: system?[position].value, second: reading.secondStep, skips: skips,
                    warning: skips && precision?.contains(speed) == true)
            }
        case .glide(let duration, let comparison):
            return try stops.map { elapsed throws(PointerError) -> ResponsePlot.Sample in
                let time = Duration.milliseconds(elapsed)
                let system = try comparison.map { baseline throws(PointerError) in try ScrollSynthesis.momentumShare(at: time, timeConstant: baseline) }
                return .init(input: elapsed, value: try ScrollSynthesis.momentumShare(at: time, timeConstant: duration), system: system)
            }
        case .smoothing(let smoothing): return stops.map { elapsed in .init(input: elapsed, value: smoothing.fraction(at: .milliseconds(elapsed))) }
        }
    }
}
