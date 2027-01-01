internal import Algorithms
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import Interface
internal import Pointer
internal import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PointerEditor {
    var usesCustom: Bool {
        switch subject {
        case _ where !explicitOnly: subject.path.flatMap { value($0) } == .custom
        case .tracking: field(\.trackingCurve) != nil
        case .wheel: field(\.wheelCurve) != nil
        case .thumb: field(\.thumbCurve) != nil
        case .padTracking: field(\.padTrackingCurve) != nil
        case .padScroll: field(\.padScrollCurve) != nil
        case .click: false
        }
    }

    var thumb: Bool { subject == .thumb }
    private var wheelSettings: PointerSettings { PointerSettings(wheel: value(\.wheel), fineSteps: value(\.fineSteps, observed: false), wheelDuration: value(\.wheelDuration)) }
    var fine: Bool { usesCustom && value(thumb ? \.thumbFineSteps : \.fineSteps, observed: false) == true }
    var posted: Bool { thumb || wheelSettings.postsWheel }
    var sharesWheel: Bool { thumb && !usesCustom && wheelSettings.wheel == .custom && !wheelSettings.postsWheel }

    func response() throws(PointerError) -> ResponsePlot? {
        switch (subject, reading) {
        case _ where explicitOnly && !usesCustom: nil
        case (.tracking, let reading?), (.padTracking, let reading?): try tracking(reading)
        case (.wheel, let reading?), (.thumb, let reading?): try wheel(reading)
        case (.padScroll, let reading?): try scroll(reading)
        default: nil
        }
    }

    private func stops(
        _ key: WritableKeyPath<PointerSettings, Double?>, indices: [Double], unit: PointerBar.Unit, reading: @escaping (Double) throws(PointerError) -> Double
    ) throws(PointerError) -> PointerBar? {
        try field(key).flatMap { field throws(PointerError) in
            let levels = try indices.map(reading)
            let measured = Dictionary(uniqueKeysWithValues: zip(indices, levels))
            func gain(_ index: Double) throws(PointerError) -> Double {
                switch measured[index] {
                case let known?: known
                case nil: try reading(index)
                }
            }
            let adjusted = try field.projecting(gain, report: report) { requested, current throws(PointerError) in
                try AccelerationCurve.selection(among: indices, nearest: requested, current: current, reading: gain).index
            }
            return NumericScale.choices(levels).flatMap { $0.canMove ? PointerBar(id: .speed, field: adjusted, scale: $0, unit: unit, digits: 2, ticks: true) : nil }
        }
    }

    // --- [TRACKING]

    func sensor() -> PointerBar? {
        reading.flatMap { unit in
            NumericScale.choices(unit.resolutions.map(Double.init), position: .linear).flatMap { scale in
                field(\.dpi, defaultValue: unit.defaultDPI).map { dpi in
                    let accepted = dpi.map({ scale.snap(Double($0)) }, { value, previous in Int(exactly: scale.snap(value)) ?? previous })
                    return PointerBar(id: .sensor, field: accepted, scale: scale, unit: .suffix("dpi"), digits: 0)
                }
            }
        }
    }

    private func tracking(_ device: Motion.Reading) throws(PointerError) -> ResponsePlot {
        let pad = device.isTrackpad
        let custom = usesCustom
        let index = try PointerError.require(value(pad ? \.padSpeed : \.speed), or: .unsupportedDomain)
        let accelerated = pad || value(\.acceleration) != false
        let base = try PointerError.require(device.calibration, or: .missingDensity)
        let system = try PointerError.require(device.pointer(at: index, accelerated: accelerated), or: .unsupportedDomain)
        let sensor = pad ? nil : self.sensor()
        let dpi = sensor.flatMap { Int(exactly: $0.field.edit.value) }
        let physical = try PointerCalibration(dpi: dpi.map(Double.init) ?? base.dpi, reportRate: base.reportRate, pointsPerMillimeter: base.pointsPerMillimeter, backingScale: base.backingScale)
        let first = try physical.countSpeed
        let median = device.motion.quantile(0.5).flatMap { $0 > 0 ? $0 : nil }
        let limits = Motion.Reading.trackingLimits(trackpad: pad)
        let factor = try physical.resolution(forCountSpeed: 1)
        let density = sensor?.scale.range ?? (physical.dpi...physical.dpi)
        let domain = min(0.15, factor / density.upperBound)...max(limits.knee?.upperBound ?? first, factor / density.lowerBound, device.motion.maximum ?? 0)
        let title: LocalizedStringResource = pad ? "Screen distance over finger distance" : "Screen distance over hand distance"
        let range: ClosedRange<Double> = try pad ? 0.4...12 : PointerError.require(limits.low, or: .infeasible)
        var plot = ResponsePlot(domain: domain, range: range, unit: "cm/s", response: title)
        let guides = try pad ? [] : physical.guides()
        let ideal = guides.first { $0.pixelsPerCount == 1 }?.gain
        let precision = device.motion.quantile(0.1).flatMap { low in device.motion.quantile(0.75).map { low...$0 } }
        let travel = device.motion.quantile(0.9).flatMap { low in device.motion.maximum.map { low...$0 } }
        plot.floor = first
        plot.guides = guides.map { ($0.gain, $0.pixelsPerCount) }
        plot.zones = [precision, travel].compactMap(\.self)
        let table: AccelerationTable? =
            switch system.curve.source {
            case .table(let table, _): table
            case .parametric: nil
            }
        var transfer = system
        switch median {
        case _ where custom:
            let calibration = try PointerError.require(device.trackingCalibration(dpi: dpi), or: .missingDensity)
            let baseline = try PointerError.require(device.system[.tracking]?.pointerTransfer(), or: .unsupportedDomain)
            func ordinate(_ speed: Double, _ curve: ParametricCurve) throws(PointerError) -> Double {
                var transfer = baseline
                transfer.curve = .parametric(curve)
                return try PointerError.require(physical.reading(at: speed, using: transfer).gain, or: .missingDensity)
            }
            let parameters =
                try pad
                ? plot.trackpad(
                    PointerError.require(field(\.padTrackingCurve), or: .unsupportedDomain), calibration: calibration, limits: limits, reference: median, report: report, ordinate: ordinate)
                : plot.custom(
                    PointerError.require(field(\.trackingCurve), or: .missingInterval), calibration: calibration, subject: subject, lattice: guides.map(\.gain), suggestion: ideal,
                    knee: travel?.lowerBound, report: report, ordinate: ordinate)
            transfer = baseline
            transfer.curve = .parametric(parameters)
        case let reference? where pad || accelerated && table == nil:
            let speed = try stops(pad ? \.padSpeed : \.speed, indices: device.trackingStops, unit: .multiplier) { index throws(PointerError) in
                let transfer = try PointerError.require(device.pointer(at: index), or: .unsupportedDomain)
                return try PointerError.require(physical.reading(at: reference, using: transfer).gain, or: .missingDensity)
            }
            plot.speed(speed, at: reference)
        case let reference?:
            let indices = device.trackingStops
            let allowed = try PointerError.require(indices.first, or: .unsupportedDomain)...PointerError.require(indices.last, or: .unsupportedDomain)
            func gain(_ index: Double) throws(PointerError) -> Double {
                let transfer = try PointerError.require(device.pointer(at: index, accelerated: accelerated), or: .unsupportedDomain)
                return try PointerError.require(physical.reading(at: reference, using: transfer).gain, or: .missingDensity)
            }
            let stops = try accelerated ? indices.map(gain) : guides.map(\.gain)
            let bounds = accelerated ? stops.minAndMax().map { $0.min...$0.max } ?? range : range
            let speed = try field(\.speed).map { field throws(PointerError) in
                let adjusted = try field.projecting(gain, report: report) { gain, previous throws(PointerError) in
                    let target = try PointerError.require(physical.pointsPerCount(forGain: gain), or: .missingDensity)
                    return switch table {
                    case let table?: try physical.index(in: table, matchingPointsPerCount: target, at: reference, through: system, allowed: allowed, current: previous).encoded.index
                    case nil: try max(target, PointerError.require(device.system[.tracking]?.minimum, or: .unsupportedDomain))
                    }
                }
                return PointerBar(
                    id: .speed, field: adjusted, scale: .logarithmic(bounds, attracting: stops), unit: .multiplier, digits: 2, ticks: accelerated,
                    recommendation: accelerated ? nil : ideal.map { ($0, "One display pixel per sensor count", nil) })
            }
            plot.speed(speed, at: reference)
        case nil: plot.needsMotion = true
        }
        switch sensor {
        case var sensor?:
            let suggestion =
                try custom || accelerated
                ? nil : physical.matching(pointsPerCount: physical.reading(at: first, using: system).pointsPerCount, pixelsPerCount: 1, in: PointerCalibration.Resolutions(device.resolutions))
            let scale = sensor.scale
            sensor.recommendation = suggestion.flatMap { values in
                let same = values.dpi == dpi && values.pointsPerCount == index
                return same
                    ? nil : (Double(values.dpi), "Nearest sensor setting for one pixel per count at this speed", { match(dpi: values.dpi, pointsPerCount: values.pointsPerCount, scale: scale) })
            }
            plot.bars.append(sensor)
            plot.grip(sensor, along: .bottom, position: { factor / $0 }, value: { factor / $0 })
        case nil: break
        }
        try plot.measure(
            .tracking(physical, transfer, comparison: custom ? system : nil, skips: !pad, dots: accelerated && !custom), rates: device.motion, step: first, editor: self,
            including: [median].compactMap(\.self))
        return plot
    }

    // --- [SCROLLING]

    private func scroll(_ device: Motion.Reading) throws(PointerError) -> ResponsePlot {
        let index = try PointerError.require(value(\.padScrollingSpeed), or: .unsupportedDomain)
        let sensor = try PointerError.require(device.calibration, or: .missingDensity)
        let calibration = try PointerError.require(device.scrollCalibration(), or: .unsupportedDomain)
        func parameters(at index: Double) throws(PointerError) -> ParametricCurve {
            switch try device.scroll(at: index)?.curve.source {
            case .parametric(let parameters)?: return parameters
            default: throw .unsupportedDomain
            }
        }
        let transfer = try PointerError.require(device.system[.scrolling]?.wheelTransfer(along: .vertical), or: .unsupportedDomain)
        let first = try sensor.countSpeed
        let reference = device.wheelRates.quantile(0.5).flatMap { $0 > 0 ? $0 : nil }
        let system = try parameters(at: index)
        let limits = Motion.Reading.trackingLimits(trackpad: true)
        let domain = min(first, 0.15)...max(limits.knee?.upperBound ?? first, first, device.wheelRates.maximum ?? 0)
        var plot = ResponsePlot(domain: domain, range: 0.4...12, unit: "cm/s", response: "Content distance over finger distance")
        let custom = usesCustom
        let delivered: ParametricCurve
        switch reference {
        case _ where custom:
            let field = try PointerError.require(self.field(\.padScrollCurve), or: .unsupportedDomain)
            delivered = try plot.trackpad(field, calibration: calibration, limits: limits, reference: reference, report: report, ordinate: calibration.value)
        case let reference?:
            delivered = system
            let speed = try stops(\.padScrollingSpeed, indices: device.scrollingStops, unit: .multiplier) { index throws(PointerError) in
                try calibration.value(at: reference, using: parameters(at: index))
            }
            plot.speed(speed, at: reference)
        case nil:
            delivered = system
            plot.needsMotion = true
        }
        try plot.measure(.scroll(sensor, transfer, delivered, comparison: custom ? system : nil), rates: device.wheelRates, step: first, editor: self, including: [reference].compactMap(\.self))
        return plot
    }

    // --- [WHEELS]

    func release() -> PointerBar? {
        let step = HIDPP.SmartShift.Threshold.quarterTurnsPerSecond(1).turnsPerSecond
        switch (reading, reading?.wheel?.ratchetsPerTurn, field(\.release), step) {
        case (let device?, let ratchets?, let field?, let step?) where ratchets > 0 && !device.releases.isEmpty:
            let factor = step * Double(ratchets)
            let thresholds = device.releases.filter { $0 != .max }
            let never = (Double(thresholds.max() ?? 0) + 1) * factor
            let rates = thresholds.map { Double($0) * factor } + [never]
            let edit = field.map({ $0 == .max ? never : Double($0) * factor }, { rate, previous in rate == never ? .max : UInt8(exactly: (rate / factor).rounded()) ?? previous })
            return NumericScale.choices(rates, position: .linear).map { PointerBar(id: .release, field: edit, scale: $0, unit: .suffix("notches/s"), digits: 2, maximum: "Never") }
        default: return nil
        }
    }

    private func wheel(_ device: Motion.Reading) throws(PointerError) -> ResponsePlot {
        let axis: PointerFilter.Snapshot.Axis = thumb ? .horizontal : .vertical
        let index = try PointerError.require(value(\.scrollingSpeed), or: .unsupportedDomain)
        let system = try PointerError.require(device.scroll(at: index, along: axis), or: .unsupportedDomain)
        let rates = thumb ? device.thumbRates : device.wheelRates
        let steps = try device.subdivision(thumb: thumb, fine: fine)
        let cliff: Double = Duration.seconds(1) / WheelTransfer.gapLimit
        let median = rates.quantile(0.5)
        let limits = Motion.Reading.wheelLimits(thumb: thumb)
        let distances = try PointerError.require(limits.low, or: .infeasible)
        let turns = try PointerError.require(limits.knee, or: .infeasible)
        let release = thumb ? nil : self.release()
        let domain = 0.5...max(turns.upperBound, rates.maximum ?? 0, release?.scale.range.upperBound ?? 0)
        var plot = ResponsePlot(domain: domain, range: 0.5...distances.upperBound, unit: thumb ? "steps/s" : "notches/s", response: "Points per step", quantity: .points)
        let custom = usesCustom
        let shared = sharesWheel
        var transfer = system
        var horizontal: ParametricCurve?
        var referenceSpeed: Double?
        switch median {
        case _ where custom:
            let calibration = try PointerError.require(thumb ? device.thumbCalibration(fine: fine) : device.scrollCalibration(), or: .unsupportedDomain)
            let curve = try PointerError.require(field(thumb ? \.thumbCurve : \.wheelCurve), or: .missingInterval)
            let initial = curve.edit.origin ?? curve.edit.value
            let base = Int(exactly: Motion.pointsPerLine)
            let spacing = try base.flatMap { line throws(PointerError) in try steps?.suggestion(near: Motion.pointsPerLine, multipleOf: line) ?? Motion.pointsPerLine }
            let lattice = spacing.map { Array(stride(from: $0, through: distances.upperBound, by: $0)) } ?? []
            let suggestion = try base.flatMap { line throws(PointerError) in try steps?.suggestion(near: initial.low, multipleOf: line, within: distances) }
            let encoded = try plot.custom(curve, calibration: calibration, subject: subject, lattice: lattice, suggestion: suggestion, knee: rates.quantile(0.9), report: report) {
                rate, curve throws(PointerError) in
                switch axis {
                case .horizontal: return try calibration.value(at: rate, using: curve)
                default:
                    var wheel = system
                    wheel.curve = .parametric(curve)
                    return try wheel.reading(at: rate).steady.distance
                }
            }
            horizontal = thumb ? encoded : nil
            referenceSpeed = thumb ? calibration.slow : nil
            transfer.curve = .parametric(encoded)
        case _ where shared: transfer.curve = try .parametric(device.response(value(\.wheelCurve), using: device.scrollCalibration()))
        default:
            switch system.curve.source {
            case .table:
                plot.cliff = cliff
                let floor = try system.reading(at: cliff).first.distance
                plot.guides.append((position: floor, pixels: nil))
            case .parametric: break
            }
            switch median {
            case let reference?:
                let speed = try stops(\.scrollingSpeed, indices: device.scrollingStops, unit: .suffix("pt")) { index throws(PointerError) in
                    let transfer = try PointerError.require(device.scroll(at: index, along: axis), or: .unsupportedDomain)
                    return try transfer.reading(at: reference).steady.distance
                }
                plot.speed(speed, at: reference)
            case nil: plot.needsMotion = true
            }
        }
        switch release {
        case let bar?:
            let never = bar.scale.range.upperBound
            let maximum = plot.domain.upperBound
            plot.grip(bar, position: { $0 == never ? maximum : $0 }, value: { min($0, never) })
            plot.bars.append(bar)
        case nil: break
        }
        let historyCount = try system.reading(at: plot.domain.upperBound).steady.entryCount
        let perWindow: Double = Duration.seconds(1) / WheelHistory().span
        let ratesAtBoundary = (1..<max(1, historyCount)).map { Double($0) * perWindow }
        let changes: [Double] = [cliff] + ratesAtBoundary.filter { $0 > cliff }
        let edges: [Double] = changes.flatMap { rate in [rate.nextDown, rate, rate.nextUp] }
        let anchors = edges + [median].compactMap(\.self)
        let step = steps?.stepsPerIncrement ?? 1
        let increment = fine ? device.calibration?.reportRate.map { $0 * step } : nil
        let perTurn = thumb ? device.thumb.map { Double($0.nativeCountsPerTurn) } : device.wheel?.ratchetsPerTurn.map(Double.init)
        let response = ResponsePlot.Transfer.wheel(
            transfer, thumb: horizontal, reference: referenceSpeed, comparison: custom ? system : nil, band: plot.cliff != nil, incrementRate: increment,
            stepsPerTurn: perTurn.flatMap { $0 > 0 ? $0 : nil })
        try plot.measure(response, rates: rates, step: step, editor: self, including: anchors)
        return plot
    }
}

extension WheelHistory.Output { nonisolated var distance: Double { get throws(PointerError) { try fields(pointsPerLine: Motion.pointsPerLine, minimumLines: Motion.minimumLines).travel } } }
