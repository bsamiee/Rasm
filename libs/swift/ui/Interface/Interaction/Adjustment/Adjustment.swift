public import CoreGraphics
public import Foundation
internal import MemberwiseInit
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum AdjustmentPointer: Hashable, Sendable {
    case position(in: CGRect? = nil, isReversed: Bool = false)
    case steps(every: CGFloat? = nil, movesScale: Bool = false)

    var isPositional: Bool {
        switch self {
        case .position: true
        case .steps: false
        }
    }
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
        case .stops: isEnd || scale.isStop(value) ? value : nil
        }
    }
}

@MemberwiseInit(.public) public struct AdjustmentMetrics: Hashable, Sendable {
    enum Activation: Equatable {
        case reset
        case edit
        case place
        case step(at: TimeInterval)
    }

    public var distance: CGFloat? = nil
    public var coarseFactor: Double = 10
    public var fineFactor: Double = 0.1
    public var respondsToScroll: Bool = true
    public var drag: Drag.Configuration = .init()
    public var coarse: EventModifiers = .shift
    public var fine: EventModifiers = .option
    public var bypass: EventModifiers = .option
    public var reset: EventModifiers = .option

    var centered: Self {
        var bar = self
        (bar.coarse, bar.fine, bar.bypass) = modifiers == Self().modifiers ? ([], .shift, .command) : (coarse, fine, bypass)
        return bar
    }

    private var modifiers: SIMD4<Int> { SIMD4(coarse.rawValue, fine.rawValue, bypass.rawValue, reset.rawValue) }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(distance)
        hasher.combine(coarseFactor)
        hasher.combine(fineFactor)
        hasher.combine(respondsToScroll)
        hasher.combine(drag)
        hasher.combine(modifiers)
    }

    package func response(to modifiers: EventModifiers) -> (factor: Double, bypassesAttraction: Bool) {
        let (isCoarse, isFine) = (matches(coarse, in: modifiers), matches(fine, in: modifiers))
        let factor = isCoarse == isFine ? 1 : (isCoarse ? coarseFactor : fineFactor).positiveFinite ?? 1
        return (factor, bypass == fine ? isFine && !isCoarse : matches(bypass, in: modifiers))
    }

    func activation(for press: Contact, isRepeat: Bool, canEdit: Bool, canReset: Bool, doubleClickInterval: TimeInterval) -> Activation? {
        switch press.clickCount {
        case _ where canReset && matches(reset, in: press.modifiers): press.clickCount == 1 ? .reset : nil
        case _ where !canEdit: .place
        case 2 where isRepeat: .edit
        case 1 where press.modifiers.isDisjoint(with: [.command, .control]): .step(at: press.timestamp + doubleClickInterval)
        default: nil
        }
    }

    private func matches(_ required: EventModifiers, in modifiers: EventModifiers) -> Bool { !required.isEmpty && modifiers.isSuperset(of: required) }
}

public struct AdjustableAxis: ~Sendable {
    let title: Text
    package private(set) var axis = Axis.horizontal
    let scale: NumericScale
    package let admitted: NumericScale
    let describe: (Double, Locale) -> Text

    public init(
        _ title: LocalizedStringResource, on scale: NumericScale, limits: ClosedRange<Double>? = nil, format: some NumericFormatStyle = FloatingPointFormatStyle<Double>.number, unit: Text? = nil
    ) { self.init(Text(title), on: scale, limits: limits, format: format, unit: unit) }

    init(_ title: Text, on scale: NumericScale, admitted: NumericScale? = nil, describe: @escaping (Double, Locale) -> Text) {
        (self.title, self.scale, self.admitted, self.describe) = (title, scale, admitted ?? scale, describe)
    }

    init(_ title: Text, on scale: NumericScale, limits: ClosedRange<Double>? = nil, format: any NumericFormatStyle, unit: Text?) {
        self.init(title, on: scale, admitted: scale.restricted(to: limits), field: scale.field(in: limits), format: format, unit: unit)
    }

    init(_ title: Text, on scale: NumericScale, admitted: NumericScale, field: NumericScale, format: any NumericFormatStyle, unit: Text?) {
        self.init(title, on: scale, admitted: admitted) { value, locale in
            let number = Text(verbatim: format.text(value, on: field, locale: locale))
            return unit.map { Text("\(number) \($0)", bundle: .module) } ?? number
        }
    }

    package func along(_ axis: Axis) -> Self {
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
        var parts: [Int]
        var cursor: SIMD2<Double>
        var isRelative = true
        var factor: Double?
    }

    let parts: [AdjustableAxis]
    let pointer: AdjustmentPointer
    let metrics: AdjustmentMetrics
    let distance: CGFloat
    let size: CGSize
    let layoutDirection: LayoutDirection
    let thumbRadius: CGFloat

    private var isRange: Bool { parts.count == 2 && parts[0].axis == parts[1].axis }

    private var area: (rect: CGRect, isReversed: Bool) {
        let whole = CGRect(origin: .zero, size: size)
        return switch pointer {
        case .position(let area, let isReversed): (area ?? whole, isReversed)
        case .steps: (whole, false)
        }
    }

    func track(of part: Int) -> AdjustmentTrack { AdjustmentTrack(in: area.rect, of: size, along: parts[part].axis, isReversed: area.isReversed, layoutDirection: layoutDirection) }

    // --- [HOLDING]

    func thumb(near point: CGPoint, values: SIMD2<Double>) -> Int? {
        func distance(_ part: Int) -> CGFloat { separation(from: point, toThumb: part, values: values) }
        let nearest = parts.indices.min { first, next in distance(first) < distance(next) }
        return nearest.flatMap { part in distance(part) <= thumbRadius ? part : nil }
    }

    func hold(at point: CGPoint, values: SIMD2<Double>) -> Hold {
        let moving = parts.indices.filter { parts[$0].admitted.canMove }
        let (held, isRelative): ([Int], Bool) =
            switch pointer {
            case .steps: (moving, true)
            case .position where isRange: rangeHold(at: point, values: values, moving: moving)
            case .position: (moving, parts.indices.allSatisfy { separation(from: point, toThumb: $0, values: values) <= thumbRadius })
            }
        let cursor =
            isRelative
            ? values
            : held.reduce(values) { cursor, part in
                let fraction = track(of: part).fraction(at: point[parts[part].axis])
                return cursor.replacing(part, with: parts[part].scale.value(at: fraction))
            }
        return Hold(parts: held, cursor: cursor, isRelative: isRelative)
    }

    private func separation(from point: CGPoint, toThumb part: Int, values: SIMD2<Double>) -> CGFloat {
        abs(track(of: part).position(at: parts[part].scale.fraction(of: values[part])) - point[parts[part].axis])
    }

    private func rangeHold(at point: CGPoint, values: SIMD2<Double>, moving: [Int]) -> ([Int], Bool) {
        let thumb = thumb(near: point, values: values)
        let (first, last) = (parts[0].scale.fraction(of: values.x), parts[1].scale.fraction(of: values.y))
        let fraction = track(of: 0).fraction(at: point[parts[0].axis])
        let selected: Int? =
            switch thumb {
            case .some where first == last: nil
            case let part?: part
            case nil: fraction - first <= last - fraction && fraction < last ? 0 : 1
            }
        return (moving.filter { $0 == selected }, thumb != nil)
    }

    // --- [MOVING]

    func move(_ hold: Hold, by delta: CGSize, modifiers: EventModifiers, values: SIMD2<Double>) -> (hold: Hold, values: SIMD2<Double>) {
        let (factor, bypass) = metrics.response(to: modifiers)
        let isUndecided = isRange && hold.parts.isEmpty && hold.isRelative
        let ahead = isUndecided ? travel(of: 0, by: delta, factor: factor) : 0
        let thumb = ahead < 0 ? 0 : 1
        let isFree = ahead != 0 && parts[thumb].admitted.neighbor(of: values[thumb], by: ahead < 0 ? -1 : 1) != nil
        let held = Hold(parts: isFree ? [thumb] : hold.parts, cursor: hold.factor ?? factor == factor ? hold.cursor : values, isRelative: hold.isRelative, factor: factor)
        let moved = held.parts.reduce((cursor: held.cursor, values: values)) { moved, part in
            let movement = isUndecided ? ahead : travel(of: part, by: delta, factor: factor)
            let next = push(part, of: held, by: movement, bypass: bypass, value: values[part])
            return (cursor: moved.cursor.replacing(part, with: next.cursor), values: moved.values.replacing(part, with: next.value))
        }
        return (Hold(parts: held.parts, cursor: moved.cursor, factor: factor), moved.values)
    }

    func runsAlong(_ delta: CGSize) -> Bool {
        let axis: Axis = abs(delta.width) > abs(delta.height) ? .horizontal : .vertical
        return delta != .zero && parts.contains { $0.axis == axis && $0.admitted.canMove }
    }

    func scroll(_ hold: Hold, by event: WheelEvent, modifiers: EventModifiers, values: SIMD2<Double>) -> (hold: Hold, values: SIMD2<Double>) {
        let direction: Double = event.isDirectionInvertedFromDevice ? 1 : -1
        let movement = CGSize(width: event.delta.dx * direction, height: event.delta.dy * direction)
        switch event.unit {
        case .points: return move(hold, by: movement, modifiers: modifiers, values: values)
        case .lines:
            let factor = metrics.response(to: modifiers).factor * (area.isReversed ? -1 : 1)
            let next = stepped(hold.parts, from: values) { part in Double(forward(movement, along: part.axis).rounded(.awayFromZero)) * factor }
            return (Hold(parts: hold.parts, cursor: next), next)
        }
    }

    func press(_ key: RovingDelta, factor: Double, only part: Int?, values: SIMD2<Double>, reversedAxes: Axis.Set = []) -> SIMD2<Double>? {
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
        let isLine = parts.allSatisfy { $0.axis == parts.first?.axis }
        let targets = parts.indices.filter { index in (part ?? index) == index && (axis.map { isLine || parts[index].axis == $0 } ?? parts[index].admitted.isBounded) }
        let next = stepped(targets, from: values) { part in axis == part.axis && (area.isReversed || reversedAxes.contains(part.axis == .horizontal ? .horizontal : .vertical)) ? -steps : steps }
        return Edit.matches(next, values) ? nil : next
    }

    func step(_ part: Int, toward point: CGPoint, factor: Double, values: SIMD2<Double>) -> SIMD2<Double> {
        let way = track(of: part).fraction(at: point[parts[part].axis]) - parts[part].scale.fraction(of: values[part])
        return stepped([part], from: values) { _ in way == 0 ? 0 : way > 0 ? factor : -factor }
    }

    private func stepped(_ targets: [Int], from values: SIMD2<Double>, by steps: (AdjustableAxis) -> Double) -> SIMD2<Double> {
        targets.reduce(values) { next, index in next.replacing(index, with: parts[index].admitted.neighbor(of: values[index], by: steps(parts[index])) ?? values[index]) }
    }

    private func forward(_ movement: CGSize, along axis: Axis) -> CGFloat { axis == .vertical ? -movement.height : layoutDirection == .rightToLeft ? -movement.width : movement.width }

    private func travel(of part: Int, by movement: CGSize, factor: Double) -> Double {
        let (extent, isBackward): (CGFloat, Bool) =
            switch pointer {
            case .position(_, let isReversed): (track(of: part).length, isReversed)
            case .steps(_, let movesScale): (distance, movesScale)
            }
        let travel = Double(forward(movement, along: parts[part].axis) / extent) * (isBackward ? -factor : factor)
        return extent > 0 && travel.isFinite ? travel : 0
    }

    private func push(_ index: Int, of hold: Hold, by travel: Double, bypass: Bool, value: Double) -> (cursor: Double, value: Double) {
        let (part, cursor) = (parts[index], hold.cursor[index])
        let next =
            switch pointer {
            case .position: part.admitted.clamp(part.scale.value(at: part.scale.fraction(of: cursor) + travel))
            case .steps: part.admitted.travelling(from: cursor, by: travel)
            }
        return switch pointer {
        case .position where travel == 0 && !hold.isRelative: (cursor, part.admitted.snap(cursor, bypassingAttraction: bypass))
        case _ where travel == 0 || part.admitted.isPassed(by: cursor, toward: travel): (cursor, value)
        case .position: (next, part.admitted.snap(next, bypassingAttraction: bypass))
        case .steps: (next, part.admitted.resting(at: next, from: value, factor: hold.factor ?? 1, bypassingAttraction: bypass))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGPoint { fileprivate subscript(axis: Axis) -> CGFloat { axis == .horizontal ? x : y } }

extension SIMD2 {
    fileprivate func replacing(_ index: Int, with scalar: Scalar) -> Self {
        var next = self
        next[index] = scalar
        return next
    }
}
