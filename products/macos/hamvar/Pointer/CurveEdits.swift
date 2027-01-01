internal import Canvas
internal import Encoding
internal import Foundation
internal import Interface
internal import Pointer
internal import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PointerField {
    func projecting<Part: Equatable>(
        _ read: @escaping (Value) throws(PointerError) -> Part, report: @escaping (PointerError) -> Void, restoring: ((Value, Value) throws(PointerError) -> Value)? = nil,
        write: @escaping (Part, Value) throws(PointerError) -> Value
    ) throws(PointerError) -> PointerField<Part> {
        let snapshot = edit.value
        let initial = try read(snapshot)
        func change<Input>(_ transform: @escaping (Input, Value) throws(PointerError) -> Value) -> (Input, Value) -> Value {
            { next, prior in
                do throws(PointerError) { return try transform(next, prior) } catch {
                    report(error)
                    return prior
                }
            }
        }
        return map(
            { input in
                do throws(PointerError) { return try input == snapshot ? initial : read(input) } catch {
                    report(error)
                    return initial
                }
            }, change(write), restoring: restoring.map { change($0) })
    }
}

extension NumericScale {
    nonisolated static func logarithmic(_ limits: ClosedRange<Double>, attracting stops: [Double] = []) -> Self {
        let scale = Self(in: limits, position: .logarithmic) ?? Self(in: limits)
        return scale.canMove && !stops.isEmpty ? scale.attracting(stops, within: 0.06 / log(limits.upperBound / limits.lowerBound)) : scale
    }

    nonisolated static func choices(_ values: [Double], position: Position = .logarithmic) -> Self? {
        let sorted = Set(values).sorted()
        return sorted.first.flatMap { first in sorted.last.flatMap { last in Self(in: first...last, position: position, stops: .values(sorted)) } }
    }
}

extension ResponsePlot {
    mutating func custom(
        _ requested: PointerField<CurveCalibration.Request>, calibration: CurveCalibration, subject: PointerSubject, lattice: [Double], suggestion: Double?, knee: Double?,
        report: @escaping (PointerError) -> Void, ordinate: @escaping (Double, ParametricCurve) throws(PointerError) -> Double
    ) throws(PointerError) -> ParametricCurve {
        let tracking = subject == .tracking
        let original = requested.edit.value
        let current = try calibration.projecting(.low(original.low), from: original)
        let encoded = try current.encoded()
        let delivered = try calibration.reading(of: encoded)
        let limits = current.limits
        func parameters(_ request: CurveCalibration.Request) throws(PointerError) -> ParametricCurve {
            try request == original ? encoded : calibration.projecting(.low(request.low), from: request).encoded()
        }
        func measured(_ request: CurveCalibration.Request) throws(PointerError) -> CurveCalibration.Request {
            let actual = try request == original ? delivered : calibration.reading(of: parameters(request))
            return .init(low: actual.low, ratio: actual.ratio ?? 1, knee: actual.knee ?? request.knee, rise: actual.rise ?? request.rise, rollOff: actual.rollOff)
        }
        func component<Part: Equatable>(_ path: WritableKeyPath<CurveCalibration.Request, Part>, _ edit: @escaping (Part) -> CurveCalibration.Edit) throws(PointerError) -> PointerField<Part> {
            func copying(_ source: CurveCalibration.Request, into prior: CurveCalibration.Request) -> CurveCalibration.Request {
                var next = prior
                next[keyPath: path] = source[keyPath: path]
                return next
            }
            return try requested.projecting(
                { request throws(PointerError) in try measured(request)[keyPath: path] }, report: report, restoring: copying,
                write: { proposed, prior throws(PointerError) in try copying(calibration.projecting(edit(proposed), from: prior).accepted, into: prior) })
        }
        let lows = try PointerError.require(limits.low, or: .infeasible)
        let ratios = try PointerError.require(limits.ratio, or: .infeasible)
        let knees = try PointerError.require(limits.knee, or: .infeasible)
        let speed = PointerBar(
            id: tracking ? .speed : .distance, field: try component(\.low, CurveCalibration.Edit.low), scale: .logarithmic(lows, attracting: lattice), unit: tracking ? .multiplier : .suffix("pt"),
            digits: tracking ? 2 : 0, recommendation: suggestion.map { ($0, tracking ? "One display pixel per sensor count" : "Whole points at each wheel increment", nil) })
        let acceleration = PointerBar(id: .acceleration, field: try component(\.ratio, CurveCalibration.Edit.ratio), scale: .logarithmic(ratios), unit: .multiplier, minimum: "Off")
        let kneeBar = PointerBar(
            id: .knee, field: try component(\.knee) { .knee(at: $0) }, scale: .logarithmic(knees, attracting: [knee].compactMap(\.self)), unit: .suffix(unit), digits: tracking ? 1 : 0,
            recommendation: current.accepted.ratio > 1 ? knee.map { ($0, "Start of the fastest tenth of measured motion", nil) } : nil)
        bars += [speed, acceleration, kneeBar]
        rise = try component(\.rise, CurveCalibration.Edit.rise)
        point(speed, at: calibration.slow)
        let origin = requested.edit.origin ?? original
        let start = try origin == original ? current : calibration.projecting(.low(origin.low), from: origin)
        let maximum = tracking ? Motion.Reading.trackingLimits(trackpad: false) : Motion.Reading.wheelLimits(thumb: subject == .thumb)
        let top = start.accepted.low * (maximum.ratio ?? ratios).upperBound
        let limit = try origin == original ? delivered.limitingGain : calibration.reading(of: start.encoded()).limitingGain
        range = range.lowerBound...max(range.upperBound, top, limit ?? top)
        func position(_ request: CurveCalibration.Request) throws(PointerError) -> SIMD2<Double> {
            let curve = try parameters(request)
            let actual = try request == original ? delivered : calibration.reading(of: curve)
            let speed = actual.knee ?? request.knee
            return try SIMD2(speed, ordinate(speed, curve))
        }
        let point = try requested.projecting(position, report: report) { next, prior throws(PointerError) in
            let previous = try position(prior)
            let edit = CurveCalibration.Edit.knee(at: next.x, value: next.y == previous.y ? nil : next.y)
            let accepted = try calibration.projecting(edit, from: prior).accepted
            var result = prior
            result.knee = next.x == previous.x ? prior.knee : accepted.knee
            result.ratio = next.y == previous.y ? prior.ratio : accepted.ratio
            return result
        }
        let hint = try kneeBar.suggested.map { proposed throws(PointerError) in try position(calibration.projecting(.knee(at: proposed), from: original).accepted) }
        handles.append(
            ChartHandle(
                id: .knee, point: point.edit, x: kneeBar.axis, y: AdjustableAxis(tracking ? "Gain" : "Points", on: .logarithmic(range)), reset: Text("Reset"),
                recommendation: hint.map { ($0, kneeBar.reason, kneeBar.recommend) }))
        switch limits.rollOff {
        case let end?:
            let roll = try component(\.rollOff, CurveCalibration.Edit.rollOff).map({ $0 ?? end.upperBound }, { value, _ in value >= end.upperBound ? nil : value })
            let rollOff = PointerBar(id: .rollOff, field: roll, scale: .logarithmic(end), unit: .suffix(unit), digits: tracking ? 1 : 0, maximum: "Never")
            try horizontal(rollOff) { speed throws(PointerError) in try ordinate(speed, encoded) }
        case nil: break
        }
        ceiling = delivered.limitingGain.flatMap { value in current.accepted.ratio > 1 ? (delivered.knee ?? current.accepted.knee, delivered.rollOff ?? domain.upperBound, value) : nil }
        return encoded
    }

    mutating func trackpad(
        _ field: PointerField<ParametricCurve>, calibration: CurveCalibration, limits: CurveCalibration.Limits, reference: Double?, report: @escaping (PointerError) -> Void,
        ordinate: (Double, ParametricCurve) throws(PointerError) -> Double
    ) throws(PointerError) -> ParametricCurve {
        let first = calibration.slow
        let encoded = try field.edit.value.encoded()
        let measured: Double
        switch reference {
        case let reference? where reference > first: measured = reference
        default:
            needsMotion = true
            return encoded
        }
        let current = try calibration.reading(of: encoded, reference: measured)
        func read(_ parameters: ParametricCurve) throws(PointerError) -> CurveCalibration.Reading {
            try parameters == encoded ? current : calibration.reading(of: parameters.encoded(), reference: measured)
        }
        func control(
            _ term: ParametricCurve.Term, value: @escaping (CurveCalibration.Reading) -> Double, edit: @escaping (Double) -> CurveCalibration.Edit
        ) throws(PointerError) -> PointerField<Double> {
            try field.projecting(
                { parameters throws(PointerError) in try value(read(parameters)) }, report: report,
                restoring: { original, prior throws(PointerError) in
                    func coefficient(_ key: ParametricCurve.Term) -> Double { (term == key ? original : prior)[key] }
                    return try ParametricCurve(
                        linear: coefficient(.linear), parabolic: coefficient(.parabolic), cubic: prior[.cubic], quartic: prior[.quartic], knee: coefficient(.knee), rollOff: prior[.rollOff])
                }, write: { value, prior throws(PointerError) in try calibration.projecting(edit(value), from: prior, reference: measured).parameters })
        }
        let low = try control(.linear, value: \.low, edit: CurveCalibration.Edit.low)
        let speed = PointerBar(id: .speed, field: low, scale: .logarithmic(limits.low ?? range), unit: .multiplier, digits: 2)
        let ratio = try control(.parabolic, value: { $0.ratio ?? 1 }, edit: CurveCalibration.Edit.ratio)
        let acceleration = PointerBar(id: .acceleration, field: ratio, scale: .logarithmic(limits.ratio ?? range), unit: .multiplier, minimum: "Off")
        let bend = try control(.knee, value: { $0.knee ?? first }, edit: { .knee(at: $0) })
        let knee = PointerBar(id: .knee, field: bend, scale: .logarithmic(limits.knee ?? domain), unit: .suffix(unit))
        bars += [speed, acceleration]
        point(speed, at: first)
        let referencePoint = try field.projecting(
            { curve throws(PointerError) in
                let result = try read(curve)
                return SIMD2(measured, result.low * (result.ratio ?? 1))
            }, report: report,
            write: { next, curve throws(PointerError) in
                let target = try next.y / read(curve).low
                return try calibration.projecting(.ratio(target), from: curve, reference: measured).parameters
            })
        let base = try field.edit.origin.map(read)?.low ?? current.low
        range = range.lowerBound...max(range.upperBound, base * acceleration.scale.range.upperBound)
        let x = AdjustableAxis("Finger speed", on: NumericScale(in: measured...measured))
        let y = AdjustableAxis("Gain", on: .logarithmic(range))
        handles.append(ChartHandle(id: .acceleration, point: referencePoint.edit, x: x, y: y, reset: Text("Reset")))
        try horizontal(knee) { speed throws(PointerError) in try ordinate(speed, encoded) }
        return encoded
    }

    private mutating func horizontal(_ bar: PointerBar, ordinate: (Double) throws(PointerError) -> Double) throws(PointerError) {
        let limits = bar.scale.range
        domain = min(domain.lowerBound, limits.lowerBound)...max(domain.upperBound, limits.upperBound)
        let end = bar.id == .rollOff ? domain.upperBound : limits.upperBound
        let x = end == limits.upperBound ? bar.axis : AdjustableAxis(bar.id.title, on: .logarithmic(limits.lowerBound...end), unit: bar.unit?.label)
        func position(_ speed: Double) -> Double { speed == limits.upperBound ? end : speed }
        let height = try ordinate(position(bar.field.edit.value))
        let point = bar.field.edit.map({ SIMD2(position($0), height) }, { point, _ in min(point.x, limits.upperBound) })
        bars.append(bar)
        handles.append(ChartHandle(id: bar.id, point: point, x: x, y: AdjustableAxis(response, on: NumericScale(in: height...height)), reset: Text("Reset")))
    }
}
