internal import Algorithms
internal import Canvas
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import Interface
internal import Pointer
internal import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PointerEditor {
    func response() throws(PointerError) -> ResponsePlot? {
        switch (subject.spec.response, reading?.response) {
        case (let spec?, let response?) where !explicitOnly || usesCustom: try plot(response, as: spec)
        case (.some, _), (nil, _): nil
        }
    }

    private func plot(_ response: PointerResponse, as spec: PointerSubject.Response) throws(PointerError) -> ResponsePlot {
        let index = try PointerError.require(value(spec.speed), or: .unsupportedDomain)
        let isAccelerated = subject != .tracking || value(\.tracking.isAccelerated) != false
        let sensor = subject == .tracking ? self.sensor() : nil
        let dpi = sensor?.field.edit.value
        let speeds = spec.filter == .tracking ? response.measured.speeds : response.measured.rates(along: spec.axis)
        let reference = speeds.median.flatMap { speed in speed > 0 ? speed : nil }
        func model(_ source: PointerResponse.Source) throws(PointerError) -> ResponseModel {
            try response.model(of: source, for: spec.filter, along: spec.axis, usesFineSteps: usesFineSteps, dpi: dpi)
        }
        let (system, extent) = (try model(.system(index: index, isAccelerated: isAccelerated)), try response.extent(for: spec.filter, along: spec.axis))
        let physical = try spec.filter == .tracking ? response.calibration(dpi: dpi) : nil
        var plot = ResponsePlot(domain: extent.speeds, range: extent.values, unit: spec.unit, response: spec.title, quantity: spec.quantity)
        plot.zones = spec.filter == .tracking ? [SpeedDistribution.precisionShares, SpeedDistribution.travelShares].compactMap { shares in speeds.speeds(within: shares) } : []
        plot.floor = try physical?.countSpeed
        plot.guides = try (subject == .tracking ? physical : nil)?.guides().map { guide in (guide.gain, guide.pixelsPerCount) } ?? []
        let drawn: ResponseModel
        switch sharesWheel ? value(\.wheel.curve) : nil {
        case _ where usesCustom:
            let curve = try edit(&plot, response, as: spec, speeds: speeds, reference: reference, dpi: dpi) { speed, curve throws(PointerError) in
                try model(.curve(curve, isPosted: true)).value(at: speed)
            }
            drawn = try model(.curve(curve, isPosted: true))
        case let shared?: drawn = try model(.curve(response.curve(shared, for: .scrolling)))
        case nil:
            let onset = try system.onset
            plot.cliff = onset?.rate
            plot.guides += [onset].compactMap(\.self).map { onset in (onset.value, nil) }
            let speed = try reference.flatMap { reference throws(PointerError) in try speedBar(response, as: spec, at: reference, isAccelerated: isAccelerated, dpi: dpi) }
            plot.speed(speed, at: reference)
            drawn = system
        }
        let factor = try physical?.resolution(forCountSpeed: 1)
        func reciprocal(_ value: Double) -> Double? { factor.map { factor in factor / value } }
        plot.grip(try usesCustom || isAccelerated ? sensor : suggesting(sensor, for: system, at: index), along: .bottom, position: reciprocal, value: reciprocal)
        let (release, fastest) = (subject == .wheel ? self.release() : nil, plot.domain.upperBound)
        let never = release?.scale.range.upperBound ?? fastest
        plot.grip(release, position: { rate in rate == never ? fastest : rate }, value: { rate in min(rate, never) })
        let steps = try spec.quantity == .points ? response.subdivision(along: spec.axis, usesFineSteps: usesFineSteps)?.stepsPerIncrement ?? 1 : nil
        let increment = try usesFineSteps ? response.calibration?.reportRate.flatMap { rate in steps.map { steps in rate * steps } } : nil
        let curve = ResponsePlot.Transfer.Curve(
            model: drawn, comparison: usesCustom ? system : nil, tick: plot.floor ?? increment, marksTicks: physical != nil && isAccelerated && !usesCustom, marksSkips: subject == .tracking,
            stepsPerTurn: spec.quantity == .points ? response.hardware.stepsPerTurn(along: spec.axis) : nil)
        try plot.draw(speeds, step: steps ?? response.calibration(dpi: dpi)?.countSpeed ?? 1, editor: self)
        try plot.measure(.response(curve), editor: self, including: system.breaks(through: plot.domain.upperBound) + [reference].compactMap(\.self))
        return plot
    }

    // --- [SPEED]

    private func speedBar(_ response: PointerResponse, as spec: PointerSubject.Response, at reference: Double, isAccelerated: Bool, dpi: Double?) throws(PointerError) -> PointerBar? {
        try field(spec.speed).flatMap { field throws(PointerError) in
            func delivered(_ index: Double) throws(PointerError) -> Double {
                try response.model(of: .system(index: index, isAccelerated: isAccelerated), for: spec.filter, along: spec.axis, dpi: dpi).value(at: reference)
            }
            let adjusted = try field.projecting(delivered, report: report) { value, current throws(PointerError) in
                try response.index(delivering: value, at: reference, for: spec.filter, along: spec.axis, isAccelerated: isAccelerated, dpi: dpi, current: current)
            }
            let whole: (values: [Double], suggestion: Double?) = try isAccelerated ? ([], nil) : response.wholeValues(for: spec.filter, along: spec.axis, dpi: dpi, near: reference)
            let stops = try isAccelerated ? response.indices(for: spec.filter, along: spec.axis).map(delivered) : whole.values
            let bounds = isAccelerated ? stops.minAndMax().map { ends in ends.min...ends.max } : response.limits(for: spec.filter, along: spec.axis).low
            let scale =
                try response.hasContinuousIndex(for: spec.filter, isAccelerated: isAccelerated)
                ? bounds.map { bounds in NumericScale.logarithmic(bounds).attracting(stops, within: Theme.panel.adjustment.sliderReach) } : NumericScale.choices(stops)
            return scale.map { scale in
                PointerBar(
                    id: .speed, field: adjusted, scale: scale, unit: spec.quantity.scale.unit, digits: 2, ticks: isAccelerated, reach: Theme.panel.adjustment.verticalReach,
                    recommendation: whole.suggestion.map { value in (value, "One display pixel per sensor count", nil) })
            }
        }
    }

    // --- [CURVES]

    private func edit(
        _ plot: inout ResponsePlot, _ response: PointerResponse, as spec: PointerSubject.Response, speeds: SpeedDistribution, reference: Double?, dpi: Double?,
        ordinate: @escaping (Double, ParametricCurve) throws(PointerError) -> Double
    ) throws(PointerError) -> ParametricCurve {
        let calibration = try PointerError.require(
            response.curveCalibration(for: spec.filter, along: spec.axis, usesFineSteps: usesFineSteps, dpi: dpi), or: spec.filter == .tracking ? .missingDensity : .unsupportedDomain)
        let limits = response.limits(for: spec.filter, along: spec.axis)
        switch subject {
        case .padTracking, .padScroll:
            let field = try PointerError.require(self.responseField(\.parameters), or: .unsupportedDomain)
            return try plot.edit(field, calibration: calibration, limits: limits, reference: reference, report: report, ordinate: ordinate)
        case .tracking, .wheel, .thumb, .click:
            let field = try PointerError.require(self.responseField(\.curve), or: .missingInterval)
            let whole = try response.wholeValues(for: spec.filter, along: spec.axis, usesFineSteps: usesFineSteps, dpi: dpi, near: (field.edit.origin ?? field.edit.value).low)
            return try plot.edit(field, calibration: calibration, limits: limits, whole: whole, knee: speeds.quantile(SpeedDistribution.travelShares.lowerBound), report: report, ordinate: ordinate)
        }
    }

    // --- [HARDWARE]

    func sensor() -> PointerBar? {
        reading?.response.hardware.sensors.first.flatMap { sensor in
            NumericScale.choices(sensor.resolutions.map(Double.init), position: .linear).flatMap { scale in
                field(\.hardware.dpi, defaultValue: sensor.defaultDPI.map(Double.init)).map { field in
                    PointerBar(id: .sensor, field: field.over(field.edit.map({ dpi in scale.snap(dpi) }, { dpi, _ in scale.snap(dpi) })), scale: scale, unit: .suffix("dpi"), digits: 0)
                }
            }
        }
    }

    private func suggesting(_ sensor: PointerBar?, for system: ResponseModel, at index: Double) throws(PointerError) -> PointerBar? {
        switch (sensor, system, reading?.response.hardware.sensors.first) {
        case (var bar?, .pointer(let physical, let transfer), let sensor?):
            let pointsPerCount = try physical.reading(at: physical.countSpeed, using: transfer).pointsPerCount
            let match = try physical.matching(pointsPerCount: pointsPerCount, pixelsPerCount: 1, in: PointerCalibration.Resolutions(sensor.resolutions.map(Int.init)))
            let scale = bar.scale
            bar.recommendation = match.flatMap { values in
                Double(values.dpi) == physical.dpi && values.pointsPerCount == index
                    ? nil : (Double(values.dpi), "Nearest sensor setting for one pixel per count at this speed", { match(dpi: values.dpi, pointsPerCount: values.pointsPerCount, scale: scale) })
            }
            return bar
        case (_, _, _): return sensor
        }
    }

    func release() -> PointerBar? {
        let rates = reading?.response.hardware.releaseRates ?? []
        let stated = Array(zip(PointerHardware.releaseThresholds, rates))
        return rates.minAndMax().flatMap { ends in
            let never = ends.max + ends.min
            return field(\.hardware.release).flatMap { field in
                let rate = field.over(
                    field.edit.map(
                        { threshold in stated.first { entry in entry.0 == threshold }?.1 ?? never },
                        { rate, current in rate == never ? .never : stated.min { first, second in abs(first.1 - rate) < abs(second.1 - rate) }?.0 ?? current }))
                return NumericScale.choices(rates + [never], position: .linear).map { scale in
                    PointerBar(id: .release, field: rate, scale: scale, unit: .suffix("notches/s"), digits: 2, maximum: "Never")
                }
            }
        }
    }

    // --- [TIMING]

    func timing() throws(PointerError) -> ResponsePlot? {
        let isGlide = subject == .padScroll
        let scale = NumericScale.durations(isGlide ? ScrollSynthesis.timeConstants : WheelSmoothing.durations, in: .milliseconds(1), step: .milliseconds(1))
        let baseline = isGlide ? reading?.response.measured.timeConstant : nil
        let time = responseField(\.duration, fallback: baseline ?? .zero)
        let duration = time?.edit.value ?? responseValue(\.duration) ?? baseline ?? .zero
        var plot = ResponsePlot(domain: scale.range, range: 0...1, unit: "ms", response: isGlide ? "Content speed after lift" : "Share of the step delivered", quantity: .share)
        plot.grip(
            time.map { time in
                PointerBar(id: isGlide ? .inertia : .duration, field: time.over(time.edit.part(\.[units: .milliseconds(1)])), scale: scale, unit: .suffix("ms"), digits: 0, minimum: "Off")
            })
        switch subject {
        case .padScroll: try plot.measure(.glide(duration, comparison: baseline), editor: self, including: [duration / .milliseconds(1)])
        case .tracking, .wheel, .thumb, .padTracking, .click: try smooth(&plot, over: duration)
        }
        return plot.bars.isEmpty ? nil : plot
    }

    private func smooth(_ plot: inout ResponsePlot, over duration: Duration) throws(PointerError) {
        let (response, axis) = (reading?.response, subject.spec.response?.axis ?? .vertical)
        let smoothing = try WheelSmoothing(duration: duration, easing: responseValue(\.easing) ?? WheelSmoothing.easings.lowerBound)
        let steps = try response?.subdivision(along: axis, usesFineSteps: usesFineSteps)?.stepsPerIncrement ?? 1
        let gap = response?.measured.rates(along: axis).median.flatMap { rate -> Double? in rate > 0 ? Duration.seconds(steps / rate) / Duration.milliseconds(1) : nil }
        let middle = duration / 2
        let x = middle / .milliseconds(1)
        plot.rules += [gap].compactMap(\.self).filter(plot.domain.contains)
        try plot.measure(.smoothing(smoothing), editor: self, including: [x, duration / .milliseconds(1)])
        let scale = NumericScale(in: WheelSmoothing.easings)
        let easing = responseField(\.easing, fallback: smoothing.easing)
        plot.bars += [easing].compactMap(\.self).map { field in PointerBar(id: .easing, field: field, scale: scale, unit: .multiplier, digits: 2, minimum: "Even") }
        func share(_ easing: Double) throws(PointerError) -> Double { try WheelSmoothing(duration: duration, easing: easing).fraction(at: middle) }
        let handle = try (duration > .zero ? easing : nil).map { field throws(PointerError) in
            let point = try field.projecting({ easing throws(PointerError) in SIMD2(x, try share(easing)) }, report: report) { point, _ throws(PointerError) in
                try scale.snap(WheelSmoothing(duration: duration, midpointShare: point.y).easing)
            }
            let shares = try share(scale.range.lowerBound)...share(scale.range.upperBound)
            return ChartHandle(
                id: PointerBar.Parameter.easing, point: point.edit, x: AdjustableAxis("Time", on: NumericScale(in: x...x)), y: AdjustableAxis("Share", on: NumericScale(in: shares), format: .percent),
                reset: (Text("Reset"), field.edit.reset))
        }
        plot.handles += [handle].compactMap(\.self)
    }
}
