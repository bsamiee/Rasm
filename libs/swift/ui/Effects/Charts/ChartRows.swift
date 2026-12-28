internal import Algorithms
internal import ChartsLayout
public import Interface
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

    public static func colors(_ column: ChartColumn, of categories: [EffectColor]) -> Self {
        Self(column, on: ColorScale(0...Float(max(categories.count - 1, 1)), colors: categories, blend: .linear))
    }

    public static func area(_ column: ChartColumn, over values: ClosedRange<Float>, radius: Float) -> Self {
        var scale = ColorScale(values, colors: [.light(.zero), .light(SIMD4(repeating: radius))], blend: .linear)
        (scale.scale.transfer, scale.scale.strength) = (.power, 0.5)
        return Self(column, on: scale)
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
    public var color: ChartChannel = .color(.theme(\.primaryInk))
    public var opacity: ChartChannel = .number(1)
    public var count: Int? = nil
}

struct ChartTable {
    let rows: [chart_rows]
    let channels: [chart_channel]
    let knots: Pass.Plan.Resource
    let buffers: [any MTLBuffer]

    var count: UInt32 { rows.map(\.count).max() ?? 0 }
    var reads: [PassResourceUsage] { buffers.map { buffer in PassResourceUsage(resource: buffer, access: .read(stages: .dispatch)) } }
}

// --- [ROWS] ----------------------------------------------------------------------------

extension ChartRows: Ranged { public func refusals(in _: Void) -> [RenderingError.Refusal] { channels.flatMap(\.scale.refusals) } }

extension ChartRows {
    fileprivate var channels: [ChartChannel] { [radius, turn, color, opacity] }

    fileprivate var columns: [ChartColumn] { [across, up, acrossEnd ?? across, upEnd ?? up, shape] }

    func joined(by others: ChartColumn...) -> Self {
        let read = columns + channels.map(\.column) + others
        let first = read.map(\.firstRow).max() ?? 0
        let counts: [Int?] = read.map(\.count) + [count]
        var joined = self
        (joined.across, joined.up, joined.count) = (across.counted(from: first), up.counted(from: first), counts.compactMap(\.self).min() ?? 1)
        (joined.acrossEnd, joined.upEnd) = (acrossEnd?.counted(from: first), upEnd?.counted(from: first))
        return joined
    }
}

extension ChartPage {
    func table(of states: [ChartRows] = [], beside others: [ChartChannel] = []) -> ChartTable {
        let stated = others + states.flatMap(\.channels)
        let knots: [[field_knot]] = stated.map { channel in channel.scale?.knots(in: context) ?? [] }
        let firsts: [Int] = knots.map(\.count).reductions(0) { first, count in first + count }
        let channels = zip(stated, zip(firsts, knots)).map { channel, held in
            let scale: shading_value_scale = channel.scale?.scale ?? shading_value_scale(from: 0, to: 1)
            return chart_channel(
                column: channel.column.measured(), ranks: shading_texture_table(handle: 0), scale: scale, first: UInt32(held.0), knots: UInt32(held.1.count), blend: channel.scale?.blend ?? .linear)
        }
        let rows = zip(states, channels.dropFirst(others.count).chunks(ofCount: 4)).map { state, answers in
            let (columns, across, up, first) = (state.columns, frame.across.origin, frame.up.origin, answers.startIndex)
            return chart_rows(
                across: columns[0].measured(from: across), up: columns[1].measured(from: up), across_end: columns[2].measured(from: across), up_end: columns[3].measured(from: up),
                shape: columns[4].measured(), radius: answers[first], turn: answers[first + 1], color: answers[first + 2], opacity: answers[first + 3], count: UInt32(clamping: state.count ?? 0),
                anchored: 0)
        }
        let (all, places, answers): ([field_knot], [any MTLBuffer], [any MTLBuffer]) = (knots.flatMap(\.self), states.flatMap(\.columns).flatMap(\.buffers), stated.flatMap(\.column.buffers))
        return ChartTable(rows: rows, channels: Array(channels.prefix(others.count)), knots: .array(all.isEmpty ? [field_knot()] : all, accesses: []), buffers: places + answers)
    }
}

// --- [READING] -------------------------------------------------------------------------

extension ChartChannel {
    func reader(on renderer: Renderer) async throws(RenderingError) -> @Sendable (Int) -> Double {
        let number = try await column.reader(on: renderer)
        let (knots, scale): ([field_knot], shading_value_scale) = (scale?.knots(in: .idle) ?? [], scale?.scale ?? shading_value_scale(from: 0, to: 1))
        return { row in
            let value = number(row) ?? 0
            switch knots.count {
            case 0: return value
            case 1: return Double(knots[0].value.x)
            default:
                let share = scale.share(of: Float(value))
                let after = min(max(knots.partitioningIndex { knot in knot.at > share }, 1), knots.count - 1)
                let (low, high) = (knots[after - 1], knots[after])
                let way = high.at > low.at ? min(max((share - low.at) / (high.at - low.at), 0), 1) : 1
                return Double(low.value.x + way * (high.value.x - low.value.x))
            }
        }
    }
}

extension ChartRows {
    func reader(on renderer: Renderer) async throws(RenderingError) -> @Sendable (Int) -> (low: SIMD2<Double>, high: SIMD2<Double>)? {
        let columns = columns
        let (across, up) = (try await columns[0].reader(on: renderer), try await columns[1].reader(on: renderer))
        let (acrossEnd, upEnd) = (try await columns[2].reader(on: renderer), try await columns[3].reader(on: renderer))
        return { row in
            switch (across(row), up(row), acrossEnd(row), upEnd(row)) {
            case (let x?, let y?, let right?, let top?): (SIMD2(x, y), SIMD2(right, top))
            default: nil
            }
        }
    }

    func hit(row: Int, on renderer: Renderer) async throws(RenderingError) -> ChartHit? {
        let place = try await reader(on: renderer)(row)
        let value = try await color.column.count == nil ? nil : color.column.number(at: row, on: renderer)
        let heading = try await acrossEnd == nil && upEnd == nil ? turn.reader(on: renderer)(row) : nil
        return place.map { low, high in
            ChartHit(
                row: row, across: min(low.x, high.x)...max(low.x, high.x), up: min(low.y, high.y)...max(low.y, high.y), value: value, turn: heading.map { heading in .radians(heading) })
        }
    }
}
