public import CoreGraphics
public import Foundation
internal import MemberwiseInit
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum AdjustmentPointer: Hashable, Sendable {
    case position(in: CGRect? = nil, isReversed: Bool = false)
    case steps(every: CGFloat? = nil, movesScale: Bool = false)
}

public enum AdjustmentFeedback: Hashable, CaseIterable, Sendable {
    case off
    case ends
    case stops

    func mark(at value: Double, on scale: NumericScale) -> Double? {
        let isEnd = scale.isEndOrNeutral(value)
        return switch self {
        case .off: nil
        case .ends: isEnd ? value : nil
        case .stops: isEnd || scale.step != nil && scale.nearestStop(to: value) == value ? value : nil
        }
    }
}

@MemberwiseInit(.public) public struct AdjustmentMetrics: Hashable, Sendable {
    public var distance: CGFloat? = nil
    public var coarseFactor: Double = 10
    public var fineFactor: Double = 0.1
    public var respondsToScroll: Bool = true

    func factor(for modifiers: EventModifiers) -> Double {
        switch modifiers.intersection([.shift, .option]) {
        case .shift: coarseFactor
        case .option: fineFactor
        default: 1
        }
    }
}

public struct AdjustableAxis: ~Sendable {
    let title: Text
    private(set) var axis = Axis.horizontal
    let scale: NumericScale
    let admitted: NumericScale
    let describe: (Double, Locale) -> Text

    init(_ title: Text, on scale: NumericScale, limits: ClosedRange<Double>? = nil, describe: @escaping (Double, Locale) -> Text) {
        (self.title, self.scale, admitted, self.describe) = (title, scale, scale.restricted(to: limits), describe)
    }

    init(_ title: Text, on scale: NumericScale, limits: ClosedRange<Double>? = nil, format: any NumericFormatStyle, unit: Text?) {
        self.init(title, on: scale, limits: limits) { value, locale in
            let number = Text(verbatim: format.text(value, on: scale, locale: locale))
            return unit.map { Text("\(number) \($0)", bundle: .module) } ?? number
        }
    }

    public init(
        _ title: LocalizedStringResource, on scale: NumericScale, limits: ClosedRange<Double>? = nil, format: some NumericFormatStyle = FloatingPointFormatStyle<Double>.number, unit: Text? = nil
    ) { self.init(Text(title), on: scale, limits: limits, format: format, unit: unit) }

    func along(_ axis: Axis) -> Self {
        var part = self
        part.axis = axis
        return part
    }
}

struct AdjustmentTrack: Equatable {
    let length: CGFloat
    private let start: CGFloat
    private let isBackward: Bool

    init(in area: CGRect, of size: CGSize, along axis: Axis, isReversed: Bool, layoutDirection: LayoutDirection) {
        let isMirrored = axis == .horizontal && layoutDirection == .rightToLeft
        (start, length) = axis == .horizontal ? (isMirrored ? size.width - area.maxX : area.minX, area.width) : (area.minY, area.height)
        isBackward = (axis == .vertical || isMirrored) != isReversed
    }

    func fraction(at position: CGFloat) -> Double {
        let fraction = length > 0 ? min(max((position - start) / length, 0), 1) : 0
        return isBackward ? 1 - fraction : fraction
    }

    func position(at fraction: Double) -> CGFloat { start + (isBackward ? 1 - fraction : fraction) * length }
}

@MemberwiseInit struct Adjustment {
    struct Hold: Equatable {
        let parts: [Int]
        let cursor: SIMD2<Double>
        var offset: CGFloat = 0
        var isStill = true

        fileprivate func updating(_ values: SIMD2<Double>, by move: (Int) -> (cursor: Double, value: Double)) -> (hold: Self, values: SIMD2<Double>) {
            func component(_ index: Int) -> (cursor: Double, value: Double) { parts.contains(index) ? move(index) : (cursor[index], values[index]) }
            let (first, second) = (component(0), component(1))
            return (Self(parts: parts, cursor: SIMD2(first.cursor, second.cursor), offset: offset, isStill: isStill), SIMD2(first.value, second.value))
        }
    }

    let parts: [AdjustableAxis]
    let pointer: AdjustmentPointer
    let metrics: AdjustmentMetrics
    let distance: CGFloat
    let size: CGSize
    let layoutDirection: LayoutDirection
    let thumbRadius: CGFloat

    private var isRange: Bool { parts.count == 2 && parts[0].axis == parts[1].axis }

    func track(of part: Int) -> AdjustmentTrack {
        let whole = CGRect(origin: .zero, size: size)
        return switch pointer {
        case .position(let area, let isReversed): AdjustmentTrack(in: area ?? whole, of: size, along: parts[part].axis, isReversed: isReversed, layoutDirection: layoutDirection)
        case .steps: AdjustmentTrack(in: whole, of: size, along: parts[part].axis, isReversed: false, layoutDirection: layoutDirection)
        }
    }

    // --- [HOLDING]

    func thumb(near point: CGPoint, values: SIMD2<Double>) -> (part: Int, offset: CGFloat)? {
        let thumbs = parts.indices.lazy.map { part in (part: part, offset: track(of: part).position(at: parts[part].scale.fraction(of: values[part])) - point[parts[part].axis]) }
        return thumbs.filter { abs($0.offset) <= thumbRadius }.min { left, right in abs(left.offset) < abs(right.offset) }
    }

    func hold(at point: CGPoint, values: SIMD2<Double>) -> Hold {
        let fractions = parts.indices.lazy.map { part in parts[part].scale.fraction(of: values[part]) }
        switch (pointer, isRange, thumb(near: point, values: values)) {
        case (.steps, _, _), (.position, false, nil): return Hold(parts: Array(parts.indices), cursor: values)
        case (.position, false, let thumb?): return Hold(parts: Array(parts.indices), cursor: values, offset: parts.count == 1 ? thumb.offset : 0)
        case (.position, true, let thumb?): return Hold(parts: fractions[0] == fractions[1] ? [] : [thumb.part], cursor: values, offset: thumb.offset)
        case (.position, true, nil):
            let fraction = track(of: 0).fraction(at: point[parts[0].axis])
            return Hold(parts: [fraction - fractions[0] <= fractions[1] - fraction && fraction < fractions[1] ? 0 : 1], cursor: values)
        }
    }

    // --- [MOVING]

    func move(_ hold: Hold, with sample: Drag.Sample, values: SIMD2<Double>) -> (hold: Hold, values: SIMD2<Double>) {
        let factor = metrics.factor(for: sample.modifiers)
        let still = hold.isStill && hypot(sample.translation.width, sample.translation.height) < Drag.Configuration().minimumDistance
        let next = Hold(parts: hold.parts.isEmpty ? partAhead(of: sample) : hold.parts, cursor: hold.cursor, offset: hold.offset, isStill: still)
        return next.updating(values) { part in
            switch pointer {
            case .position:
                let cursor = parts[part].scale.value(at: track(of: part).fraction(at: sample.location[parts[part].axis] + hold.offset))
                return (cursor, parts[part].admitted.resting(at: cursor, isFine: factor < 1))
            case .steps: return push(part, from: hold.cursor[part], by: CGVector(dx: sample.delta.width, dy: sample.delta.height), factor: factor, value: values[part])
            }
        }
    }

    func runsAlong(_ delta: CGVector) -> Bool {
        let axis: Axis = abs(delta.dx) > abs(delta.dy) ? .horizontal : .vertical
        return parts.contains { $0.axis == axis }
    }

    func scroll(_ hold: Hold, by event: WheelEvent, factor: Double, values: SIMD2<Double>) -> (hold: Hold, values: SIMD2<Double>) {
        let direction: Double = event.isDirectionInvertedFromDevice ? 1 : -1
        let movement = CGVector(dx: event.delta.dx * direction, dy: event.delta.dy * direction)
        return hold.updating(values) { part in
            switch event.unit {
            case .points: return push(part, from: hold.cursor[part], by: movement, factor: factor, value: values[part])
            case .lines:
                let value = parts[part].admitted.advance(values[part], by: Double(forward(movement, along: parts[part].axis).rounded(.awayFromZero)) * (isReversed ? -factor : factor))
                return (value, value)
            }
        }
    }

    func press(_ key: RovingDelta, factor: Double, only part: Int?, values: SIMD2<Double>) -> SIMD2<Double>? {
        let (axis, steps): (Axis?, Double) =
            switch key {
            case .right: (.horizontal, factor)
            case .left: (.horizontal, -factor)
            case .up: (.vertical, factor)
            case .down: (.vertical, -factor)
            case .pageUp: (.vertical, metrics.coarseFactor)
            case .pageDown: (.vertical, -metrics.coarseFactor)
            case .end: (nil, .infinity)
            case .home: (nil, -.infinity)
            }
        let hasOneAxis = parts.allSatisfy { $0.axis == parts.first?.axis }
        let targets = parts.indices.filter { index in (part ?? index) == index && (axis.map { hasOneAxis || parts[index].axis == $0 } ?? parts[index].scale.isBounded) }
        let moved = Hold(parts: targets, cursor: values).updating(values) { index in
            let part = parts[index]
            let value = part.admitted.advance(values[index], by: isReversed && axis == part.axis ? -steps : steps)
            return (value, value)
        }
        return targets.isEmpty ? nil : moved.values
    }

    private var isReversed: Bool {
        switch pointer {
        case .position(_, let isReversed): isReversed
        case .steps: false
        }
    }

    private func partAhead(of sample: Drag.Sample) -> [Int] {
        let (axis, track) = (parts[0].axis, track(of: 0))
        let (start, now) = (track.fraction(at: sample.startLocation[axis]), track.fraction(at: sample.location[axis]))
        return now == start ? [] : [now < start ? 0 : 1]
    }

    private func forward(_ movement: CGVector, along axis: Axis) -> CGFloat { axis == .vertical ? -movement.dy : layoutDirection == .rightToLeft ? -movement.dx : movement.dx }

    private func push(_ part: Int, from cursor: Double, by movement: CGVector, factor: Double, value: Double) -> (cursor: Double, value: Double) {
        let (scale, admitted) = (parts[part].scale, parts[part].admitted)
        let forward = forward(movement, along: parts[part].axis)
        let distance: Double =
            switch pointer {
            case .position(_, let isReversed): Double((isReversed ? -forward : forward) / max(track(of: part).length, 1)) * (scale.range.upperBound - scale.range.lowerBound)
            case .steps(_, let movesScale): Double((movesScale ? -forward : forward) / distance) * scale.increment
            }
        let cursor = admitted.clamp(cursor + distance * factor)
        return (cursor, forward == 0 ? value : admitted.resting(at: cursor, from: value, isFine: factor < 1))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGPoint { fileprivate subscript(axis: Axis) -> CGFloat { axis == .horizontal ? x : y } }
