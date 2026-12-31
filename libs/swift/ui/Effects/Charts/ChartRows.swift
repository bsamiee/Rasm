internal import Algorithms
internal import ChartsLayout
public import Color
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ChartChannel: Equatable, Sendable {
    @Init(label: "_") public var column: ChartColumn
    @Init(label: "on") public var scale: ColorScale? = nil

    public static func number(_ value: Double) -> Self { Self(.number(value)) }

    public static func color(_ color: EffectColor) -> Self { Self(.number(0), on: ColorScale(0...1, colors: [color])) }

    public static func colors(_ column: ChartColumn, of categories: [EffectColor]) -> Self { Self(column, on: ColorScale(0...Float(max(categories.count - 1, 1)), colors: categories, blend: .linear)) }

    public static func area(_ column: ChartColumn, over values: ClosedRange<Float>, radius: Float) -> Self {
        var scale = ColorScale(values, colors: [.light(.zero), .light(SIMD4(repeating: radius))], blend: .linear)
        (scale.scale.transfer, scale.scale.strength) = (.power, 0.5)
        return Self(column, on: scale)
    }
}

extension ChartChannel {
    var refusals: [RenderingError.Refusal] { scale.refusals + (scale?.scale.transfer == .ranked ? [RenderingError.Refusal(.unsupported, stating: "Ranked chart colors require a picture")] : []) }

    func sliced(to rows: Range<Int>) -> Self { Self(column.sliced(to: rows), on: scale) }
}

extension ChartChannel {
    func reader(by pointer: ChartPointer) async throws(RenderingError) -> @Sendable (Int) -> SIMD4<Float>? {
        let (number, answer) = (try await column.reader(using: pointer.ring), scale?.answer(in: pointer.context))
        return { row in number(row, 0).flatMap { value in answer.map { answer in answer(Float(value)) } ?? SIMD4(repeating: Float(value)) } }
    }
}

@MemberwiseInit(.public) public struct ChartRows: Equatable, Sendable {
    public var across: ChartColumn = .rows
    public var up: ChartColumn
    public var acrossEnd: ChartColumn? = nil
    public var upEnd: ChartColumn? = nil
    public var shape: ChartColumn = .number(0)
    public var radius: ChartChannel = .number(3)
    public var turn: ChartChannel = .number(0)
    public var color: ChartChannel = .color(.theme(.primary))
    public var opacity: ChartChannel = .number(1)
    public var count: Int? = nil
}

extension ChartRows: Ranged { public func refusals(in _: Void) -> [RenderingError.Refusal] { channels.flatMap(\.refusals) } }

extension ChartRows {
    var authoredColors: [EffectColor] { channels.compactMap(\.scale).flatMap(\.authoredColors) }
    var range: Range<Int> { across.firstRow..<(across.firstRow + (count ?? 0)) }

    fileprivate var channels: [ChartChannel] { [radius, turn, color, opacity] }
    fileprivate var columns: [ChartColumn] { [across, up, acrossEnd, upEnd, shape].compactMap(\.self) }

    func joined(by others: ChartColumn...) -> Self {
        let read: [ChartColumn] = columns + channels.map(\.column) + others
        let first: Int = read.map(\.firstRow).max() ?? 0
        let end = read.compactMap { column in column.count.map { count in column.firstRow + count } }.min()
        let length = min(count ?? (end == nil ? 1 : Int.max), (end ?? Int.max) - first)
        return sliced(to: first..<(first + max(0, length)))
    }

    func sliced(to rows: Range<Int>) -> Self {
        Self(
            across: across.sliced(to: rows), up: up.sliced(to: rows), acrossEnd: acrossEnd?.sliced(to: rows), upEnd: upEnd?.sliced(to: rows), shape: shape.sliced(to: rows),
            radius: radius.sliced(to: rows), turn: turn.sliced(to: rows), color: color.sliced(to: rows), opacity: opacity.sliced(to: rows), count: rows.count)
    }

    func spans(since earlier: Self?) -> [(current: Self, earlier: Self)] {
        let current = joined()
        let prior = earlier?.joined() ?? current
        switch current.range {
        case prior.range: return current.range.isEmpty ? [] : [(current, prior)]
        default:
            let ends = [current.range, prior.range].flatMap { rows in [rows.lowerBound, rows.upperBound] }.sorted()
            return ends.adjacentPairs().compactMap { first, end in
                let (now, before) = (current.range.clamped(to: first..<end), prior.range.clamped(to: first..<end))
                return now.isEmpty && before.isEmpty ? nil : (current.sliced(to: now), prior.sliced(to: before))
            }
        }
    }
}

extension ChartRows {
    func reader(by pointer: ChartPointer) async throws(RenderingError) -> @Sendable (Int, SIMD2<Double>) -> (low: SIMD2<Double>, high: SIMD2<Double>)? {
        let ring = pointer.ring
        let (left, bottom) = (try await across.reader(using: ring), try await up.reader(using: ring))
        let (right, top) = (try await acrossEnd?.reader(using: ring) ?? left, try await upEnd?.reader(using: ring) ?? bottom)
        return { row, origin in
            switch (left(row, origin.x), bottom(row, origin.y), right(row, origin.x), top(row, origin.y)) {
            case (let x?, let y?, let right?, let top?): (SIMD2(x, y), SIMD2(right, top))
            default: nil
            }
        }
    }
}

struct ChartTable {
    let rows: [chart_rows]
    let channels: [chart_channel]
    let knots: Pass.Plan.Resource
    let buffers: [any MTLBuffer]

    var isEmpty: Bool { rows.allSatisfy { row in row.count == 0 } }
    var reads: [PassResourceUsage] { buffers.map { buffer in PassResourceUsage(resource: buffer, access: .read(stages: .dispatch)) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartFrame {
    func table(of states: [ChartRows] = [], beside others: [ChartChannel] = [], in context: EffectContext) throws(RenderingError) -> ChartTable {
        try RenderingError.require(states.allSatisfy { state in UInt32(exactly: state.count ?? 0) != nil }, .parameters)
        let groups = states.map(\.channels)
        let stated = others + groups.joined()
        try RenderingError.require(stated.compactMap(\.scale).allSatisfy { colors in colors.isDrawable && colors.scale.transfer != .ranked }, .parameters)
        let knots: [[field_knot]] = stated.map { channel in channel.scale?.knots(in: context) ?? [] }
        let firsts: [Int] = knots.map(\.count).reductions(0) { first, count in first + count }
        let channels = zip(stated, zip(firsts, knots)).map { channel, held in
            let scale: shading_value_scale = channel.scale?.scale ?? shading_value_scale(from: 0, to: 1)
            return chart_channel(
                column: channel.column.measured(), ranks: shading_texture_table(handle: 0), scale: scale, first: UInt32(held.0), knots: UInt32(held.1.count), blend: channel.scale?.blend ?? .linear)
        }
        let (across, up) = (across.origin, up.origin)
        let starts = groups.map(\.count).reductions(others.count, +)
        let rows = zip(states, starts).map { state, first in
            chart_rows(
                across: state.across.measured(from: across), up: state.up.measured(from: up), across_end: (state.acrossEnd ?? state.across).measured(from: across),
                up_end: (state.upEnd ?? state.up).measured(from: up), shape: state.shape.measured(), radius: channels[first], turn: channels[first + 1], color: channels[first + 2],
                opacity: channels[first + 3], count: UInt32(state.count ?? 0), anchored: 0)
        }
        let (all, places, answers): ([field_knot], [any MTLBuffer], [any MTLBuffer]) = (knots.flatMap(\.self), states.flatMap(\.columns).flatMap(\.buffers), stated.flatMap(\.column.buffers))
        return ChartTable(rows: rows, channels: Array(channels.prefix(others.count)), knots: .array(all.isEmpty ? [field_knot()] : all, accesses: []), buffers: places + answers)
    }
}
